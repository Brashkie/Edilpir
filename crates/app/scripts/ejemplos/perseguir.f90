! Va hacia el jugador si lo ve, y le hace volver al principio si lo alcanza.
subroutine al_actualizar(yo, segundos)
  use edilpir
  integer, intent(in) :: yo
  real, intent(in) :: segundos
  real, parameter :: deprisa = 2, vista = 9
  type(punto) :: aqui, alla
  real :: lejos, paso

  aqui = posicion(yo)
  alla = posicion(jugador())
  lejos = distancia(yo, jugador())
  if (lejos > vista .or. lejos < 0.1) return
  if (.not. hay_paso(aqui, alla)) return

  call mirar_a(yo, alla)
  paso = deprisa * segundos / lejos
  call mover(yo, (alla%x - aqui%x) * paso, 0.0, (alla%z - aqui%z) * paso)
end subroutine

subroutine al_tocar(yo, quien)
  use edilpir
  integer, intent(in) :: yo, quien
  call mensaje('¡Te ha pillado!')
  call perder()
end subroutine
